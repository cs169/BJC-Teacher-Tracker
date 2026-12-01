# frozen_string_literal: true

class ApplicationController < ActionController::Base
  # flash gem by default only has types of :alert and :notice
  add_flash_types :warn

  before_action :set_sentry_user
  before_action :check_teacher_admin

  include SessionsHelper

  # Prevent CSRF attacks by raising an exception.
  protect_from_forgery with: :exception

  def is_admin?
    @is_admin ||= logged_in? ? current_user.admin : false
  end

  def is_teacher?
    @is_teacher ||= logged_in? ? !current_user.admin : false
  end

  def is_verified_teacher?
    @is_verified_teacher ||= logged_in? ? !current_user.admin && current_user.display_application_status == "Validated" : false
  end

  def require_login
    unless logged_in?
      session[:redirect_on_login] = request.path
      flash[:danger] = "Please log in to access this page."
      redirect_to login_path
    end
  end

  def require_admin
    unless is_admin?
      if !logged_in?
        session[:redirect_on_login] = request.path
        flash[:danger] = "Please log in to access this page."
        redirect_to login_path
      else
        flash[:danger] = "Only admins can access this page."
        redirect_to root_path
      end
    end
  end

  def require_edit_permission
    return if current_user.id == params[:id].to_i || is_admin?

    Sentry.capture_message("Unauthorized edit: teacher #{current_user.id} attempted #{controller_name}##{action_name} on teacher #{params[:id]}")
    redirect_to edit_teacher_path(current_user.id), alert: "You can only edit your own information"
  end

  private
  def check_teacher_admin
    is_admin?
    is_teacher?
  end

  def set_sentry_user
    Sentry.set_user(id: session[:user_id], email: current_user&.primary_email)
  end
end
